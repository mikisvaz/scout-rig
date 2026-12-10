require 'scout/r/tsv'

module ScoutR
  # Persist ordinary R model objects, not a Ruby-side model cache. Loading is
  # explicit and every operation reads the current RDS file in a fresh process.
  class Model
    attr_reader :model_file

    def initialize(model_file)
      @model_file = File.expand_path(model_file.to_s)
    end

    def exists?
      File.file?(model_file)
    end

    def fit(table, formula, method: ScoutR.expr('stats::lm'), fit_args: {}, col_classes: nil, na_strings: ['NA'], **options)
      unless ScoutR::Expression === method
        raise ArgumentError, 'method must be an explicit ScoutR.expr R function expression'
      end
      ScoutR.with_table(table, col_classes: col_classes, na_strings: na_strings) do |load, _dir|
        Dir.mktmpdir('.scout-r-model-', File.dirname(model_file)) do |dir|
          target = File.join(dir, 'model.rds')
          ScoutR.run(<<~RSCRIPT, **options)
            #{load}
            model <- do.call(#{method.code}, c(list(formula=as.formula(#{ScoutR.quote(formula)}), data=data), #{ScoutR.ruby2R(fit_args)}))
            saveRDS(model, #{ScoutR.quote(target)})
          RSCRIPT
          raise ExecutionError, 'R did not produce a model' unless File.size?(target)
          File.rename(target, model_file)
        end
      end
      self
    end

    # Return the original data plus a prediction column, or multiple columns
    # when R predict() returns a matrix (e.g. confidence intervals for lm).
    def predict(table, field: 'Prediction', predict_args: {}, **options)
      raise ArgumentError, 'Missing R model: ' + model_file unless exists?
      ScoutR.transform(table, <<~RSCRIPT, **options)
        model <- readRDS(#{ScoutR.quote(model_file)})
        prediction <- do.call(stats::predict, c(list(object=model, newdata=data), #{ScoutR.ruby2R(predict_args)}))
        if (is.matrix(prediction)) {
          if (nrow(prediction) != nrow(data) || is.null(colnames(prediction))) stop('Invalid prediction matrix')
          columns <- paste(#{ScoutR.quote(field)}, colnames(prediction), sep='.')
          if (anyDuplicated(columns) || any(columns %in% names(data))) stop('Prediction column already exists')
          for (i in seq_along(columns)) data[[columns[i]]] <- prediction[,i]
        } else {
          if (!is.atomic(prediction) || length(prediction) != nrow(data)) stop('Expected one prediction per row')
          if (#{ScoutR.quote(field)} %in% names(data)) stop('Prediction column already exists')
          data[[#{ScoutR.quote(field)}]] <- prediction
        }
      RSCRIPT
    end
  end
end
