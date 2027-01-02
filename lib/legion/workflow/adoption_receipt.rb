# frozen_string_literal: true

require 'digest'
require 'legion/json'

module Legion
  module Workflow
    class AdoptionReceipt
      MAX_DETAIL_BYTES = 64 * 1024
      OUTPUT_MODE = 0o600

      class Error < StandardError; end

      class << self
        def load_detail_file(path:)
          source = read_detail_file(path: path)
          receipt = LiteralParser.new(source: receipt_literal(source: source)).parse
          validate_detail_summary!(source: source, receipt: receipt)
          receipt
        end

        def write_json_file(path:, receipt:)
          output = output_path(path: path)
          contents = Legion::JSON.dump(receipt)
          created = false

          ::File.open(output, ::File::WRONLY | ::File::CREAT | ::File::EXCL, OUTPUT_MODE) do |file|
            created = true
            file.write(contents)
            file.flush
          end

          ::File.chmod(OUTPUT_MODE, output)
          output
        rescue Errno::EACCES, Errno::EISDIR, Errno::ENOENT, Errno::ENOSPC, Errno::EROFS => e
          remove_output(path: output) if created
          raise Error, "could not write adopted receipt export: #{e.class}"
        rescue Errno::EEXIST
          raise Error, 'adopted receipt export file already exists'
        end

        def digest(receipt:)
          Digest::SHA256.hexdigest(Legion::JSON.dump(receipt))
        end

        private

        def read_detail_file(path:)
          raise Error, 'receipt detail must be a local file' unless path.is_a?(String) && !path.empty?

          stat = ::File.lstat(path)
          raise Error, 'receipt detail must be a regular local file' unless stat.file?
          raise Error, 'receipt detail exceeds 64 KiB' if stat.size > MAX_DETAIL_BYTES

          ::File.binread(path)
        rescue Errno::EACCES, Errno::EISDIR, Errno::ENOENT
          raise Error, 'receipt detail must be a readable local file'
        end

        def receipt_literal(source:)
          matches = source.each_line.filter_map do |line|
            match = line.delete_suffix("\n").delete_suffix("\r").match(/\A[ \t]*receipt[ \t]*:[ \t]*(\{.*\})[ \t]*\z/)
            match&.[](1)
          end
          raise Error, 'receipt detail must contain exactly one bounded receipt literal' unless matches.one?

          matches.first
        end

        def validate_detail_summary!(source:, receipt:)
          raise Error, 'receipt detail literal must be an object' unless receipt.is_a?(Hash)

          chain_id = summary_value(source: source, name: 'chain_id')
          relationship_id = summary_value(source: source, name: 'relationship_id')
          definition_digest = summary_value(source: source, name: 'definition_digest')
          expected = [chain_id, relationship_id, definition_digest]
          raise Error, 'receipt detail summary is incomplete or ambiguous' unless expected.all?
          raise Error, 'receipt detail chain does not match its receipt' unless chain_id == receipt[:chain_id].to_s
          unless receipt[:relationship_ids].is_a?(Array) && receipt[:relationship_ids].map(&:to_s).include?(relationship_id)
            raise Error, 'receipt detail relationship does not match its receipt'
          end
          raise Error, 'receipt detail digest does not match its receipt' unless definition_digest == receipt[:definition_digest]
        end

        def summary_value(source:, name:)
          values = source.each_line.filter_map do |line|
            match = line.delete_suffix("\n").delete_suffix("\r").match(/\A[ \t]*#{Regexp.escape(name)}[ \t]*:[ \t]*(\S+)[ \t]*\z/)
            match&.[](1)
          end
          values.one? ? values.first : nil
        end

        def output_path(path:)
          raise Error, 'receipt export output must be a local file path' unless path.is_a?(String) && !path.empty?

          output = ::File.expand_path(path)
          raise Error, 'receipt export output directory does not exist' unless ::Dir.exist?(::File.dirname(output))
          raise Error, 'receipt export output file already exists' if ::File.exist?(output) || ::File.symlink?(output)

          output
        end

        def remove_output(path:)
          ::File.delete(path) if ::File.file?(path)
        rescue Errno::ENOENT
          nil
        end
      end

      class LiteralParser
        MAX_DEPTH = 16
        MAX_NODES = 512

        def initialize(source:)
          @source = source
          @offset = 0
          @nodes = 0
        end

        def parse
          value = read_value(depth: 0)
          skip_whitespace
          fail_parse!('trailing content') unless eof?

          value
        end

        private

        def read_value(depth:)
          fail_parse!('literal nesting is too deep') if depth > MAX_DEPTH

          count_node!
          skip_whitespace
          case current_byte
          when 123 then read_hash(depth: depth + 1)
          when 91 then read_array(depth: depth + 1)
          when 34 then read_string
          when 48..57 then read_number
          else read_word
          end
        end

        def read_hash(depth:)
          expect_byte(123)
          skip_whitespace
          return {} if consume_byte(125)

          result = {}
          loop do
            key = read_label
            value = read_value(depth: depth)
            fail_parse!("duplicate key #{key}") if result.key?(key)

            result[key] = value
            skip_whitespace
            return result if consume_byte(125)

            expect_byte(44)
            skip_whitespace
          end
        end

        def read_array(depth:)
          expect_byte(91)
          skip_whitespace
          return [] if consume_byte(93)

          result = []
          loop do
            result << read_value(depth: depth)
            skip_whitespace
            return result if consume_byte(93)

            expect_byte(44)
            skip_whitespace
          end
        end

        def read_label
          skip_whitespace
          start = @offset
          fail_parse!('invalid hash key') unless label_start?(current_byte)

          @offset += 1
          @offset += 1 while label_byte?(current_byte)
          key = @source.byteslice(start, @offset - start)
          skip_whitespace
          expect_byte(58)
          key.to_sym
        end

        def read_string
          start = @offset
          escaped = false
          @offset += 1
          until eof?
            byte = current_byte
            @offset += 1
            if escaped
              escaped = false
            elsif byte == 92
              escaped = true
            elsif byte == 34
              return @source.byteslice(start, @offset - start).undump
            end
          end
          fail_parse!('unterminated string')
        rescue ArgumentError
          fail_parse!('invalid string escape')
        end

        def read_number
          start = @offset
          consume_digits
          decimal = consume_decimal
          exponent = consume_exponent
          value = @source.byteslice(start, @offset - start)
          number = decimal || exponent ? Float(value) : Integer(value, 10)
          fail_parse!('non-finite number') if number.is_a?(Float) && !number.finite?

          number
        rescue ArgumentError
          fail_parse!('invalid number')
        end

        def read_word
          start = @offset
          @offset += 1 while alpha_byte?(current_byte)
          case @source.byteslice(start, @offset - start)
          when 'true' then true
          when 'false' then false
          when 'nil' then nil
          else fail_parse!('unsupported literal')
          end
        end

        def consume_digits
          fail_parse!('invalid number') unless digit?(current_byte)

          @offset += 1 while digit?(current_byte)
        end

        def consume_decimal
          return false unless consume_byte(46)

          consume_digits
          true
        end

        def consume_exponent
          return false unless [69, 101].include?(current_byte)

          @offset += 1
          @offset += 1 if [43, 45].include?(current_byte)
          consume_digits
          true
        end

        def count_node!
          @nodes += 1
          fail_parse!('literal has too many values') if @nodes > MAX_NODES
        end

        def skip_whitespace
          @offset += 1 while [9, 10, 13, 32].include?(current_byte)
        end

        def expect_byte(byte)
          fail_parse!('unexpected token') unless consume_byte(byte)
        end

        def consume_byte(byte)
          return false unless current_byte == byte

          @offset += 1
          true
        end

        def current_byte
          @source.getbyte(@offset)
        end

        def eof?
          @offset >= @source.bytesize
        end

        def label_start?(byte)
          byte == 95 || byte&.between?(97, 122)
        end

        def label_byte?(byte)
          label_start?(byte) || digit?(byte)
        end

        def alpha_byte?(byte)
          byte&.between?(97, 122)
        end

        def digit?(byte)
          byte&.between?(48, 57)
        end

        def fail_parse!(reason)
          raise Error, "invalid Formatter receipt literal: #{reason}"
        end
      end
    end
  end
end
