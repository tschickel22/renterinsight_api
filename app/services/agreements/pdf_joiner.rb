# frozen_string_literal: true

require 'combine_pdf'
require 'open3'

module Agreements
  # Several PDFs into one, in order, with the page count of each. CombinePDF first;
  # forms with optional content (Form 500) make it raise, and those go through qpdf,
  # the same fallback printing and sealing use.
  module PdfJoiner
    class Error < StandardError; end
    Result = Struct.new(:data, :page_counts, keyword_init: true)

    module_function

    def call(pdfs)
      combined = CombinePDF.new
      counts = pdfs.map do |data|
        parsed = CombinePDF.parse(data)
        combined << parsed
        parsed.pages.length
      end
      Result.new(data: combined.to_pdf, page_counts: counts)
    rescue CombinePDF::ParsingError
      with_qpdf(pdfs)
    end

    def with_qpdf(pdfs)
      Dir.mktmpdir('join') do |dir|
        paths = pdfs.each_with_index.map do |data, i|
          File.join(dir, "#{i}.pdf").tap { |path| File.binwrite(path, data) }
        end
        out = File.join(dir, 'joined.pdf')
        _stdout, err, status = Open3.capture3('qpdf', '--empty', '--pages', *paths, '--', out)
        # 3 is qpdf's "done, with warnings".
        raise Error, "The forms could not be put together: #{err.strip.truncate(200)}" unless [0, 3].include?(status.exitstatus)

        Result.new(data: File.binread(out), page_counts: paths.map { |path| PDF::Reader.new(path).page_count })
      end
    rescue Errno::ENOENT, PDF::Reader::MalformedPDFError => e
      raise Error, "The forms could not be put together: #{e.message}"
    end
  end
end
