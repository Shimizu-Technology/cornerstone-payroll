# frozen_string_literal: true

module W4ConcurrentIndexes
  private

  def install_w4_index(table, name, columns, **options)
    invalid = connection.select_value(<<~SQL)
      SELECT NOT indisvalid FROM pg_index WHERE indexrelid = to_regclass(#{connection.quote(name.to_s)})
    SQL
    remove_index table, name: name, algorithm: :concurrently if invalid
    add_index table, columns, **options, name: name, unique: true, if_not_exists: true, algorithm: :concurrently
  end
end
