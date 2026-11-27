# frozen_string_literal: true

module R2rCore
  module Lsp
    # The file:// URIs an editor speaks and the paths they name. Both directions escape the bytes a URI may not
    # hold bare (a space, a non-ASCII character) the same way.
    module Uri
      module_function

      # The path a file:// URI names, percent escapes decoded. A URI that is not file:// is returned as it is.
      def to_path(uri)
        uri.to_s.sub(%r{\Afile://[^/]*}, "").gsub(/(?:%\h\h)+/) { |m| [m.delete("%")].pack("H*").force_encoding(Encoding::UTF_8) }
      end

      # The absolute file:// URI of `path`.
      def of(path)
        "file://#{File.expand_path(path).b.gsub(%r{[^A-Za-z0-9\-._~/]}n) { |c| format("%%%02X", c.ord) }}"
          .force_encoding(Encoding::UTF_8)
      end
    end
  end
end
