module ScoutR
  # width/height in inches for SVG/PDF, pixels for PNG.
  def self.plot(filename, code, width: nil, height: nil, variables: {}, **options)
    path = File.expand_path(filename.to_s)
    device, w, h = case File.extname(path).downcase
                   when '.svg' then ['svg', 6, 6]
                   when '.pdf' then ['pdf', 6, 6]
                   when '.png' then ['png', 600, 600]
                   else raise ArgumentError, 'Use .svg, .pdf or .png for R plots'
                   end
    width, height = width || w, height || h
    [width, height].each { |n| raise ArgumentError, 'Invalid plot dimension' unless Numeric === n && n.finite? && n.positive? }
    # Plot into a sibling temporary directory; publish only a successful file.
    Dir.mktmpdir('.scout-r-plot-', File.dirname(path)) do |dir|
      tmp = File.join(dir, File.basename(path))
      run(<<~RSCRIPT, **options)
        #{bindings(variables)}
        grDevices::#{device}(#{quote(tmp)}, width=#{ruby2R(width)}, height=#{ruby2R(height)})
        tryCatch({ #{code}\n }, finally=grDevices::dev.off())
      RSCRIPT
      raise ExecutionError, 'R did not produce a plot' unless File.file?(tmp) && File.size?(tmp)
      File.rename(tmp, path)
    end
    path
  end
end
