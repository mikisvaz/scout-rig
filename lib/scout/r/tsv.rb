require 'scout/tsv'
require 'scout/r'

module ScoutR
  # Materialize only rectangular Scout data. Do not silently flatten :double/:flat.
  def self.write_table(path, table)
    raise ArgumentError, 'Expected a Scout TSV' unless TSV === table
    raise ArgumentError, 'Use a :list or :single TSV for R' unless [:list, :single].include?(table.type)
    fields = [table.key_field, *table.fields].map(&:to_s)
    check = lambda do |value|
      raise ArgumentError, 'Nested TSV values are not supported' if Array === value || Hash === value
      text = value.nil? ? 'NA' : value.to_s
      raise ArgumentError, 'TSV cells cannot contain tabs, NUL or line breaks' if text.match?(/[\t\r\n\x00]/)
      text
    end
    raise ArgumentError, 'Invalid TSV fields' if fields.any?(&:empty?) || fields.uniq != fields || fields.first.start_with?(': ')
    File.open(path, 'w:UTF-8') do |io|
      io.puts '#: :type=:list', '#' + fields.map(&check).join("\t")
      seen = {}
      table.with_unnamed do
        table.each do |key, row|
          id = check.call(key)
          raise ArgumentError, 'Invalid or duplicate TSV key' if key.nil? || id.empty? || seen[id]
          seen[id] = true
          values = table.type == :single ? [row] : row
          raise ArgumentError, "Non-rectangular TSV row #{id.inspect}" unless Array === values && values.length == fields.length - 1
          io.puts ([id] + values.map(&check)).join("\t")
        end
      end
    end
  end

  # Read our own rectangular interchange format rather than asking the Scout
  # parser to infer metadata or treat leading # in an ID as a comment.
  def self.read_table(path, namespace: nil)
    File.open(path, 'r:UTF-8') do |io|
      header = io.gets&.chomp
      header = io.gets&.chomp while header&.start_with?('#: ')
      raise ArgumentError, 'Missing R TSV header' unless header&.start_with?('#')
      fields = header[1..-1].split("\t", -1)
      raise ArgumentError, 'Invalid R TSV fields' if fields.empty? || fields.any?(&:empty?) || fields.uniq != fields
      key_field = fields.shift
      rows = {}
      io.each_line do |line|
        cells = line.chomp.split("\t", -1)
        id = cells.shift
        raise ArgumentError, 'Invalid or duplicate R TSV key' if id.nil? || id.empty? || rows.key?(id)
        raise ArgumentError, "Non-rectangular R TSV row #{id.inspect}" unless cells.length == fields.length
        rows[id] = cells
      end
      TSV.setup(rows, type: :list, key_field: key_field, fields: fields, namespace: namespace)
    end
  end

  def self.with_table(table, col_classes: nil, na_strings: ['NA'])
    Dir.mktmpdir('scout-r-table-') do |dir|
      input = File.join(dir, 'input.tsv')
      write_table(input, table)
      load = "data <- scout.tsv(#{quote(input)}, colClasses=#{ruby2R(col_classes)}, na.strings=#{ruby2R(na_strings)})"
      yield load, dir
    end
  end

  def self.transform(table, code, col_classes: nil, na_strings: ['NA'], raw: false, **options)
    with_table(table, col_classes: col_classes, na_strings: na_strings) do |load, dir|
      output = File.join(dir, 'output.tsv')
      run(<<~RSCRIPT, **options)
        #{load}
        #{code}
        if (!is.null(data)) scout.tsv.write(#{quote(output)}, data, key.field=if (is.null(attr(data, 'key.field'))) #{quote(table.key_field)} else attr(data, 'key.field'))
      RSCRIPT
      next nil unless File.exist?(output) # data <- NULL: intentional side-effect-only script
      raw ? File.read(output, encoding: 'UTF-8') : read_table(output, namespace: table.namespace)
    end
  end

  def self.plot_table(filename, table, code, col_classes: nil, na_strings: ['NA'], **options)
    with_table(table, col_classes: col_classes, na_strings: na_strings) do |load, _dir|
      plot(filename, "#{load}\n#{code}", **options)
    end
  end
end

module TSV
  def R(code, **options)
    ScoutR.transform(self, code, **options)
  end
end
