# frozen_string_literal: true

module AxumDsl
  module Lsp
    # Quick-fix CodeActions from compiler "did you mean" suggestions on diagnostics overlapping the requested range.
    module CodeActions
      module_function

      def for(analysis, uri, range, &to_lsp)
        analysis.diagnostics.each_with_object([]) do |diag, out|
          next if diag.suggestions.nil? || diag.suggestions.empty?

          shown = to_lsp.call(analysis, diag)
          next unless R2rCore::Lsp::Diagnostics.overlaps?(shown[:range], range)

          slice = underlined(analysis, diag)
          diag.suggestions.each_with_index do |suggestion, i|
            replacement = format_replacement(slice, suggestion.to_s)
            out << {
              title: "Replace with `#{replacement}`",
              kind: "quickfix",
              isPreferred: i.zero?,
              diagnostics: [shown],
              edit: { changes: { uri => [{ range: shown[:range], newText: replacement }] } }
            }
          end
        end
      end

      def underlined(analysis, diag)
        line = analysis.line_text(diag.line)
        len = [diag.end_col - diag.col, 0].max
        line.byteslice(diag.col - 1, len).to_s
      end

      def format_replacement(slice, suggestion)
        if slice.start_with?(":") && !suggestion.start_with?(":")
          ":#{suggestion}"
        elsif slice.start_with?('"') && slice.end_with?('"') && !suggestion.start_with?('"')
          "\"#{suggestion}\""
        elsif slice.end_with?(":") && !suggestion.end_with?(":")
          "#{suggestion}:"
        elsif slice.end_with?("!") && !suggestion.end_with?("!")
          "#{suggestion}!"
        else
          suggestion
        end
      end
    end
  end
end
