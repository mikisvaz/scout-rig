require File.expand_path('../../test_helper', __dir__)
require 'scout/r/model'

class TestScoutRIntegration < Test::Unit::TestCase
  def require_r
    availability = ScoutRig::Testing::Availability
    omit("Rscript unavailable: #{ScoutR.executable}") unless availability.rscript?(executable: ScoutR.executable)
  end

  def table
    TSV.setup({'001' => [1, 3], '#two' => [2, 5], 'NA' => [3, 7]}, type: :list, key_field: 'Sample', fields: %w[x y], namespace: 'test')
  end

  def test_eval_isolated_and_typed
    require_r
    assert_equal 6.0, ScoutR.eval('sum(x)', variables: {x: [1, 2, 3]})
    assert_equal [true, false, nil], ScoutR.eval_a('c(TRUE,FALSE,NA)')
    assert_equal ["", "NA", "a\nb", nil], ScoutR.eval_a('x', variables: {x: ['', 'NA', "a\nb", nil]})
    assert_equal ['a b'], ScoutR.eval_a("names(list(#{ScoutR.hash2Rargs('a b' => 1)}))")
    ScoutR.run('private_value <- 123')
    assert_equal false, ScoutR.eval('exists("private_value")')
    error = assert_raise(ScoutR::ExecutionError) { ScoutR.run('stop("deliberate failure")') }
    assert_match(/deliberate failure/, error.stderr)
  end

  def test_tsv_exchange
    require_r
    input = table
    output = input.R('data$z <- data$x + data$y')
    assert_equal 'Sample', output.key_field
    assert_equal %w[x y z], output.fields
    assert_equal %w[001 #two NA], output.keys
    assert_equal '4', output['001'][2]
    assert_equal 'test', output.namespace
    assert_equal %w[x y], input.fields
    assert_nil input.R('data <- NULL')
    raw = input.R('data <- data[FALSE, , drop=FALSE]', raw: true)
    assert_match(/#Sample\tx\ty/, raw)
  end

  def test_tsv_character_values_and_empty_tables
    require_r
    input = TSV.setup({'001' => ['001', 'NA', '#text'], '002' => ['', 'x', 'a"b']}, type: :list, key_field: 'Key', fields: %w[code label other])
    output = input.R('stopifnot(is.character(data$code), data$label[1] == "NA")', col_classes: %w[character character character character], na_strings: [])
    assert_equal ['001', 'NA', '#text'], output['001'].to_a
    assert_equal ['', 'x', 'a"b'], output['002'].to_a
    empty = TSV.setup({}, type: :list, key_field: 'Key', fields: ['x'])
    assert_equal [], empty.R('stopifnot(nrow(data) == 0L)').keys
  end

  def test_rejects_nonrectangular_types_before_running_r
    bad = TSV.setup({'k' => [['a', 'b']]}, type: :double, key_field: 'Key', fields: ['x'])
    assert_raise(ArgumentError) { bad.R('data') }
  end

  def test_model_round_trip_and_plot
    require_r
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'fit.rds')
      model = ScoutR::Model.new(file).fit(table, 'y ~ x')
      assert model.exists?
      predicted = ScoutR::Model.new(file).predict(table)
      assert_in_delta 3.0, predicted['001']['Prediction'].to_f, 1e-8
      pdf = File.join(dir, 'plot.pdf')
      ScoutR.plot_table(pdf, predicted, 'plot(data$x, data$Prediction)')
      assert_equal '%PDF', File.binread(pdf, 4)
      previous = File.binread(pdf)
      assert_raise(ScoutR::ExecutionError) { ScoutR.plot(pdf, 'stop("fail")') }
      assert_equal previous, File.binread(pdf)
    end
  end
end
