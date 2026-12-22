# frozen_string_literal: true

require "strscan"

module AIOptimizer
  # Counts Codex MCP servers. System Ruby 2.6 has no TOML parser, so this reads the
  # structure of the file and discards every value except server names.
  class CodexConfig
    ESCAPE = /\\(?:[btnfre"\\]|x\h{2}|u\h{4}|U\h{8})/.freeze
    ESCAPED = { "b" => "\b", "t" => "\t", "n" => "\n", "f" => "\f", "r" => "\r", "e" => "\e" }.freeze
    BASIC_STRING = /"(?:[^"\\\n]|#{ESCAPE})*"/.freeze
    STRINGS = [
      /"""(?:[^"\\]|#{ESCAPE}|\\[ \t]*\r?\n|"{1,2}(?!"))*"{3,5}/, /'''(?:[^']|'{1,2}(?!'))*'{3,5}/,
      BASIC_STRING, /'[^'\n]*'/
    ].freeze
    TIME = /\d\d:\d\d(?::\d\d(?:\.\d+)?)?/.freeze
    SCALAR = /(?:true|false|\d{4}-\d\d-\d\d(?:[Tt\ ]#{TIME}(?:[Zz]|[+-]\d\d:\d\d)?)?|#{TIME}|
               0x\h(?:_?\h)*|0o[0-7](?:_?[0-7])*|0b[01](?:_?[01])*|[+-]?(?:inf|nan|(?:0|[1-9](?:_?\d)*)(?:\.\d(?:_?\d)*)?(?:[eE][+-]?\d(?:_?\d)*)?))(?![\w.:+-])/x.freeze
    MAX_DEPTH = 64
    BLANKS = /[ \t]*/.freeze
    GAPS = /(?:[ \t\r\n]|#[^\n]*)*/.freeze
    LINE_END = /[ \t]*(?:#[^\n]*)?(?:\r?\n|\z)/.freeze

    def self.mcp_servers(text)
      new(text).mcp_servers
    end

    def initialize(text)
      raise ConfigError, "invalid Codex configuration" unless text.valid_encoding?

      @scanner = StringScanner.new(text)
      @names = []
      @defined = {}
      @depth = 0
    end

    def mcp_servers
      table = []
      until @scanner.skip(GAPS) && @scanner.eos?
        if @scanner.skip(/\[\[/)
          table = key_path
          expect(/\]\]/)
          define_array(table)
          record(table, :array)
        elsif @scanner.skip(/\[/)
          table = key_path
          expect(/\]/)
          define(table)
          record(table, :table)
        else
          assignment(table)
        end
        expect(LINE_END)
      end
      @names.uniq.length
    end

    private

    def expect(pattern)
      @scanner.scan(pattern) || raise(ConfigError, "invalid Codex configuration")
    end

    def assignment(table)
      path = table + key_path
      define(path)
      # A table created by a dotted key cannot get a header of its own later.
      ((table.length + 1)...path.length).each { |length| @defined[path.first(length)] ||= :dotted }
      expect(/=/)
      @scanner.skip(BLANKS)
      record(path, value(path))
      # A value is complete where it is written; no later line can add to it.
      @defined[path] = :closed unless path.first.nil?
    end

    # TOML allows each table and key once. Tables inside an array are separate from each other.
    def define(path)
      return if path.first.nil?
      raise ConfigError, "invalid Codex configuration" if inside_value?(path) || @defined[path]

      @defined[path] = true
    end

    # Each header of an array starts a new table, so earlier keys may be used again.
    def define_array(path)
      raise ConfigError, "invalid Codex configuration" if inside_value?(path) || ![nil, :array].include?(@defined[path])

      @defined.delete_if { |other, _state| other.first(path.length) == path }
      @defined[path] = :array
    end

    def inside_value?(path)
      (1...path.length).any? { |length| @defined[path.first(length)] == :closed }
    end

    def record(path, kind)
      return unless path.first == "mcp_servers"
      # Codex accepts only tables here, so anything else is not a server.
      raise ConfigError, "invalid MCP server definitions" if path.length < 3 && kind != :table

      @names << path[1] if path.length > 1
    end

    def key_path
      keys = []
      loop do
        @scanner.skip(BLANKS)
        keys << key
        @scanner.skip(BLANKS)
        return keys unless @scanner.skip(/\./)
      end
    end

    def key
      text = expect(/#{BASIC_STRING}|'[^'\n]*'|[A-Za-z0-9_-]+/)
      return text[1..-2] if text.start_with?("'")
      return text unless text.start_with?('"')

      decoded = text[1..-2].gsub(/\\(?:x(\h{2})|u(\h{4})|U(\h{8})|(.))/) do
        code = Regexp.last_match.captures.first(3).compact.first
        letter = Regexp.last_match(4)
        code ? [code.hex].pack("U") : ESCAPED.fetch(letter, letter)
      end
      decoded.valid_encoding? ? decoded : raise(ConfigError, "invalid Codex configuration")
    rescue RangeError
      raise ConfigError, "invalid Codex configuration"
    end

    def value(path)
      return :string if STRINGS.any? { |pattern| @scanner.skip(pattern) }
      return nested { array } if @scanner.skip(/\[/)
      return nested { inline_table(path) } if @scanner.skip(/\{/)

      expect(SCALAR)
      :scalar
    end

    def nested
      raise ConfigError, "Codex configuration is nested too deeply" if (@depth += 1) > MAX_DEPTH

      yield.tap { @depth -= 1 }
    end

    def array
      loop do
        @scanner.skip(GAPS)
        return :array if @scanner.skip(/\]/)

        value([])
        @scanner.skip(GAPS)
        @scanner.skip(/,/) || expect(/(?=\])/)
      end
    end

    def inline_table(path)
      loop do
        @scanner.skip(GAPS)
        return :table if @scanner.skip(/\}/)

        # Tables inside an array have no name of their own.
        path.empty? ? assignment([nil]) : assignment(path)
        @scanner.skip(GAPS)
        @scanner.skip(/,/) || expect(/(?=\})/)
      end
    end
  end
end
