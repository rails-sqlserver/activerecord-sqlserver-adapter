# frozen_string_literal: true

module ActiveRecord
  module ConnectionAdapters
    module SQLServer
      module DatabaseStatements
        READ_QUERY = ActiveRecord::ConnectionAdapters::AbstractAdapter.build_read_query_regexp(:begin, :commit, :dbcc, :explain, :save, :select, :set, :rollback, :waitfor, :use) # :nodoc:
        private_constant :READ_QUERY

        def write_query?(sql) # :nodoc:
          !READ_QUERY.match?(sql)
        rescue ArgumentError # Invalid encoding
          !READ_QUERY.match?(sql.b)
        end

        def perform_query(raw_connection, intent)
          sql = intent.processed_sql

          if intent.has_binds?
            types, params = sp_executesql_types_and_parameters(intent.binds)
            sql = sp_executesql_sql(intent.processed_sql, types, params, intent.notification_payload[:name])
          end

          id_insert_table_name = query_requires_identity_insert?(sql)

          result, affected_rows = if id_insert_table_name
            with_identity_insert_enabled(id_insert_table_name, raw_connection) do
              internal_exec_sql_query(sql, raw_connection)
            end
          else
            internal_exec_sql_query(sql, raw_connection)
          end

          verified!
          intent.notification_payload[:affected_rows] = affected_rows
          intent.notification_payload[:row_count] = result.count
          result
        end

        # Method `perform_query` already returns an `ActiveRecord::Result` so we have nothing to cast here. This is
        # different to the MySQL/PostgreSQL adapters where the raw result is converted to `ActiveRecord::Result` in
        # `cast_result`.
        def cast_result(result)
          result
        end

        # Returns the affected rows from results.
        def affected_rows(raw_result)
          column_name = lowercase_schema_reflection ? "affectedrows" : "AffectedRows"
          raw_result&.first&.fetch(column_name, nil)
        end

        # Returns the affected rows from results or handle.
        def affected_rows_from_results_or_handle(raw_result, handle)
          affected_rows(raw_result) || handle.affected_rows
        end

        def internal_exec_sql_query(sql, conn)
          handle = internal_raw_execute(sql, conn)
          results = handle_to_names_and_values(handle, ar_result: true)

          [results, affected_rows_from_results_or_handle(results, handle)]
        ensure
          finish_statement_handle(handle)
        end

        # Executes the delete statement and returns the number of rows affected.
        def delete(arel, name = nil, binds = [])
          if binds.any?
            ActiveRecord.deprecator.warn(<<~MSG.squish)
              Passing `binds` as a positional argument to `delete` is
              deprecated and will be removed in Rails 8.3. Use
              `Arel.sql(sql_with_placeholders, *binds)` to carry bind values
              inside the arel node instead —
              `delete(sql, name, binds)` becomes
              `delete(Arel.sql(sql, *binds), name)`.
            MSG
          end

          # Clear query cache if the connection pool is configured to do so.
          if pool.dirties_query_cache
            ActiveRecord::Base.clear_query_caches_for_current_thread
          end

          intent = QueryIntent.new(adapter: self, arel: arel, name: name, binds: binds)

          # Add `SELECT @@ROWCOUNT` to the end of the SQL to get the number of affected rows. This is needed because SQL Server does not return the number of affected rows in the same way as other databases.
          sql = intent.processed_sql.present? ? intent.processed_sql : intent.raw_sql
          intent.instance_variable_set(:@processed_sql, "#{sql}; SELECT @@ROWCOUNT AS AffectedRows")

          intent.execute!
          intent.affected_rows
        end

        # Executes the update statement and returns the number of rows affected.
        def update(arel, name = nil, binds = [])
          if binds.any?
            ActiveRecord.deprecator.warn(<<~MSG.squish)
              Passing `binds` as a positional argument to `update` is
              deprecated and will be removed in Rails 8.3. Use
              `Arel.sql(sql_with_placeholders, *binds)` to carry bind values
              inside the arel node instead —
              `update(sql, name, binds)` becomes
              `update(Arel.sql(sql, *binds), name)`.
            MSG
          end

          # Clear query cache if the connection pool is configured to do so.
          if pool.dirties_query_cache
            ActiveRecord::Base.clear_query_caches_for_current_thread
          end

          intent = QueryIntent.new(adapter: self, arel: arel, name: name, binds: binds)

          # Add `SELECT @@ROWCOUNT` to the end of the SQL to get the number of affected rows. This is needed because SQL Server does not return the number of affected rows in the same way as other databases.
          sql = intent.processed_sql.present? ? intent.processed_sql : intent.raw_sql
          intent.instance_variable_set(:@processed_sql, "#{sql}; SELECT @@ROWCOUNT AS AffectedRows")

          intent.execute!
          intent.affected_rows
        end

        def begin_db_transaction
          query_command("BEGIN TRANSACTION", "TRANSACTION", allow_retry: true, materialize_transactions: false)
        end

        def transaction_isolation_levels
          super.merge snapshot: "SNAPSHOT"
        end

        def begin_isolated_db_transaction(isolation)
          set_transaction_isolation_level(transaction_isolation_levels.fetch(isolation))
          begin_db_transaction
        end

        def set_transaction_isolation_level(isolation_level)
          query_command("SET TRANSACTION ISOLATION LEVEL #{isolation_level}", "TRANSACTION", allow_retry: true, materialize_transactions: false)
        end

        def commit_db_transaction
          query_command("COMMIT TRANSACTION", "TRANSACTION", allow_retry: false, materialize_transactions: true)
        end

        def exec_rollback_db_transaction
          query_command("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", "TRANSACTION", allow_retry: false, materialize_transactions: true)
        end

        def case_sensitive_comparison(attribute, value)
          column = column_for_attribute(attribute)

          if column.collation && !column.case_sensitive?
            attribute.eq(Arel::Nodes::Bin.new(value))
          else
            super
          end
        end

        # We should propose this change to Rails team
        def insert_fixtures_set(fixture_set, tables_to_delete = [])
          fixture_inserts = []

          fixture_set.each do |table_name, fixtures|
            fixtures.each_slice(insert_rows_length) do |batch|
              fixture_inserts << build_fixture_sql(batch, table_name)
            end
          end

          table_deletes = tables_to_delete.map { |table| "DELETE FROM #{quote_table_name table}" }
          total_sqls = Array.wrap(table_deletes + fixture_inserts)

          disable_referential_integrity do
            transaction(requires_new: true) do
              total_sqls.each do |sql|
                execute sql, "Fixtures Load"
                yield if block_given?
              end
            end
          end
        end

        def can_perform_case_insensitive_comparison_for?(column)
          column.type == :string && (!column.collation || column.case_sensitive?)
        end
        private :can_perform_case_insensitive_comparison_for?

        def default_insert_value(column)
          if column.is_identity?
            table_name = quote(quote_table_name(column.table_name))
            Arel.sql("IDENT_CURRENT(#{table_name}) + IDENT_INCR(#{table_name})")
          else
            super
          end
        end
        private :default_insert_value

        # SQL Server refuses to truncate a table that another table's foreign key references, even
        # with the constraint disabled. Delete the rows of such a table instead, and reseed its
        # identity so that the next id is the seed again, as it would be after a truncate. An
        # identity that has never been used is left alone, since reseeding it would make the next
        # id the reseed value itself rather than the value after it.
        def build_truncate_statements(table_names)
          object_names = table_names.map { |table_name| quote(quote_table_name(table_name)) }
          values = object_names.each_with_index.map { |object_name, position| "(#{position}, #{object_name})" }

          reseed_values = select_rows(<<~SQL.squish, "SCHEMA").to_h
            SELECT t.position, CAST(ic.seed_value AS bigint) - CAST(ic.increment_value AS bigint)
            FROM (VALUES #{values.join(", ")}) AS t (position, name)
            LEFT JOIN sys.identity_columns AS ic ON ic.object_id = OBJECT_ID(t.name) AND ic.last_value IS NOT NULL
            WHERE EXISTS (
              SELECT 1 FROM sys.foreign_keys AS fk
              WHERE fk.referenced_object_id = OBJECT_ID(t.name) AND fk.parent_object_id <> fk.referenced_object_id
            )
          SQL

          table_names.each_with_index.flat_map do |table_name, position|
            next build_truncate_statement(table_name) unless reseed_values.key?(position)

            statements = ["DELETE FROM #{quote_table_name(table_name)}"]
            reseed_value = reseed_values[position]
            statements << "DBCC CHECKIDENT (#{object_names[position]}, RESEED, #{reseed_value}) WITH NO_INFOMSGS" if reseed_value
            statements
          end
        end
        private :build_truncate_statements

        def _exec_insert(intent, pk = nil, sequence_name = nil, returning: nil) # :nodoc:
          apply_returning_to!(intent, returning)
          intent.execute!
          intent.cast_result
        end

        def build_insert_sql(insert) # :nodoc:
          # Use regular insert if not skipping/updating duplicates.
          return build_sql_for_regular_insert(insert:) unless insert.skip_duplicates? || insert.update_duplicates?

          insert_all = insert.send(:insert_all)
          columns_with_uniqueness_constraints = get_columns_with_uniqueness_constraints(insert_all:, insert:)

          # If we do not have any columns that might have conflicting values just execute a regular insert, else use merge.
          if columns_with_uniqueness_constraints.flatten.empty?
            build_sql_for_regular_insert(insert:)
          else
            build_sql_for_merge_insert(insert:, insert_all:, columns_with_uniqueness_constraints:)
          end
        end

        def build_sql_for_merge_insert(insert:, insert_all:, columns_with_uniqueness_constraints:) # :nodoc:
          insert_all.inserts.reverse! if insert.update_duplicates?

          sql = <<~SQL
            MERGE INTO #{insert.model.quoted_table_name} WITH (UPDLOCK, HOLDLOCK) AS target
            USING (
              SELECT *
              FROM (
                SELECT #{insert.send(:columns_list)}, #{partition_by_columns_with_uniqueness_constraints(columns_with_uniqueness_constraints:)}
                FROM (#{merge_insert_values_list(insert:, insert_all:)})
                AS t1 (#{insert.send(:columns_list)})
              ) AS ranked_source
              WHERE #{is_first_record_across_all_uniqueness_constraints(columns_with_uniqueness_constraints:)}
            ) AS source
            ON (#{joining_on_columns_with_uniqueness_constraints(columns_with_uniqueness_constraints:)})
          SQL

          if insert.update_duplicates?
            sql << " WHEN MATCHED THEN UPDATE SET "

            if insert.raw_update_sql?
              sql << insert.raw_update_sql
            else
              if insert.record_timestamps?
                sql << build_sql_for_recording_timestamps_when_updating(insert:)
              end

              sql << insert.updatable_columns.map { |column| "target.#{quote_column_name(column)}=source.#{quote_column_name(column)}" }.join(",")
            end
          end
          sql << " WHEN NOT MATCHED BY TARGET THEN"
          sql << " INSERT (#{insert.send(:columns_list)}) VALUES (#{insert_all.keys_including_timestamps.map { |column| "source.#{quote_column_name(column)}" }.join(", ")})"
          sql << build_sql_for_returning(insert:, insert_all: insert.send(:insert_all))
          sql << ";"

          sql
        end

        # For `nil` identity columns we need to ensure that the values do not match so that they are all inserted.
        # Method is a combination of `ActiveRecord::InsertAll#values_list` and `ActiveRecord::ConnectionAdapters::SQLServer::DatabaseStatements#default_insert_value`.
        def merge_insert_values_list(insert:, insert_all:)
          connection = insert.send(:connection)
          identity_index = 0

          types = insert.send(:extract_types_for, insert.keys_including_timestamps)

          values_list = insert_all.map_key_with_value do |key, value|
            if Arel::Nodes::SqlLiteral === value
              value
            elsif insert.primary_keys.include?(key) && value.nil?
              column = insert.model.columns_hash[key]

              if column.is_identity?
                identity_index += 1
                table_name = quote(quote_table_name(column.table_name))
                Arel.sql("IDENT_CURRENT(#{table_name}) + (IDENT_INCR(#{table_name}) * #{identity_index})")
              else
                connection.default_insert_value(column)
              end
            else
              ActiveModel::Type::SerializeCastValue.serialize(type = types[key], type.cast(value))
            end
          end

          connection.visitor.compile(Arel::Nodes::ValuesList.new(values_list))
        end

        # === SQLServer Specific ======================================== #

        def execute_procedure(proc_name, *variables)
          vars = if variables.any? && variables.first.is_a?(Hash)
            variables.first.map { |k, v| "@#{k} = #{quote(v)}" }
          else
            variables.map { |v| quote(v) }
          end.join(", ")
          sql = "EXEC #{proc_name} #{vars}".strip

          result = nil
          intent = QueryIntent.new(adapter: self, processed_sql: sql)

          start_intent_log(intent)
          begin
            with_raw_connection do |conn|
              result = internal_raw_execute(intent.processed_sql, conn)
              verified!
              options = {as: :hash, cache_rows: true, timezone: ActiveRecord.default_timezone || :utc}

              result.each(options) do |row|
                r = row.with_indifferent_access
                yield(r) if block_given?
              end

              result = result.each.map { |row| row.is_a?(Hash) ? row.with_indifferent_access : row }
              intent.notification_payload[:row_count] = result.count
            end

            finish_intent_log(intent)
            result
          rescue => error
            error.set_query(intent.processed_sql, intent.binds) if error.is_a?(StatementInvalid)
            finish_intent_log(intent, exception: error)
            raise
          end
        end

        def with_identity_insert_enabled(table_name, conn)
          # If the table name is a view, we need to get the base table name for enabling identity insert.
          table_name = view_table_name(table_name) if view_exists?(table_name)
          quoted_table_name = quote_table_name(table_name)

          set_identity_insert(quoted_table_name, conn, true)
          yield
        ensure
          set_identity_insert(quoted_table_name, conn, false)
        end

        def use_database(database = nil)
          return if sqlserver_azure?

          name = SQLServer::Utils.extract_identifiers(database || @connection_parameters[:database]).quoted
          execute("USE #{name}", "SCHEMA") unless name.blank?
        end

        def user_options
          return {} if sqlserver_azure?

          rows = select_rows("DBCC USEROPTIONS WITH NO_INFOMSGS", "SCHEMA")
          rows = rows.first if rows.size == 2 && rows.last.empty?
          rows.each_with_object(HashWithIndifferentAccess.new) do |row, values|
            if row.instance_of? Hash
              set_option = row.values[0].gsub(/\s+/, "_")
              user_value = row.values[1]
            elsif row.instance_of? Array
              set_option = row[0].gsub(/\s+/, "_")
              user_value = row[1]
            end
            values[set_option] = user_value
          end
        end

        def user_options_dateformat
          if sqlserver_azure?
            select_value "SELECT [dateformat] FROM [sys].[syslanguages] WHERE [name] = @@LANGUAGE", "SCHEMA"
          else
            user_options["dateformat"]
          end
        end

        def user_options_isolation_level
          if sqlserver_azure?
            sql = %(SELECT CASE [transaction_isolation_level]
                    WHEN 0 THEN NULL
                    WHEN 1 THEN 'READ UNCOMMITTED'
                    WHEN 2 THEN 'READ COMMITTED'
                    WHEN 3 THEN 'REPEATABLE READ'
                    WHEN 4 THEN 'SERIALIZABLE'
                    WHEN 5 THEN 'SNAPSHOT' END AS [isolation_level]
                    FROM [sys].[dm_exec_sessions]
                    WHERE [session_id] = @@SPID).squish
            select_value sql, "SCHEMA"
          else
            user_options["isolation_level"]
          end
        end

        def user_options_language
          if sqlserver_azure?
            select_value "SELECT @@LANGUAGE AS [language]", "SCHEMA"
          else
            user_options["language"]
          end
        end

        def newid_function
          select_value "SELECT NEWID()"
        end

        def newsequentialid_function
          select_value "SELECT NEWSEQUENTIALID()"
        end

        protected

        def apply_returning_to!(intent, returning)
          sql = intent.raw_sql
          table_ref = query_requires_identity_insert?(sql) || get_table_name(sql)
          pk = schema_cache.primary_keys(table_ref)

          returning ||= pk
          returning = Array(returning)

          sql = if pk && use_output_inserted? && !database_prefix_remote_server?
            if (exclude_output_inserted = exclude_output_inserted_table_name?(table_ref, sql))
              apply_returning_to_using_temp_table(sql, pk, exclude_output_inserted)
            else
              apply_returning_to_using_output_inserted(sql, returning)
            end
          else
            apply_returning_to_using_scope_identity(sql)
          end

          intent.raw_sql = sql
        end

        def apply_returning_to_using_scope_identity(sql)
          "#{sql}; SELECT CAST(SCOPE_IDENTITY() AS bigint) AS Ident"
        end

        def apply_returning_to_using_temp_table(sql, pk, exclude_output_inserted)
          pk_and_types = Array(pk).map do |subkey|
            {
              quoted: SQLServer::Utils.extract_identifiers(subkey).quoted,
              id_sql_type: exclude_output_inserted_id_sql_type(subkey, exclude_output_inserted)
            }
          end

          <<~SQL.squish
            DECLARE @ssaIdInsertTable table (#{pk_and_types.map { |pk_and_type| "#{pk_and_type[:quoted]} #{pk_and_type[:id_sql_type]}" }.join(", ")});
            #{sql.dup.insert sql.index(/ (DEFAULT )?VALUES/i), " OUTPUT #{pk_and_types.map { |pk_and_type| "INSERTED.#{pk_and_type[:quoted]}" }.join(", ")} INTO @ssaIdInsertTable"}
            SELECT #{pk_and_types.map { |pk_and_type| "CAST(#{pk_and_type[:quoted]} AS #{pk_and_type[:id_sql_type]}) #{pk_and_type[:quoted]}" }.join(", ")} FROM @ssaIdInsertTable
          SQL
        end

        def apply_returning_to_using_output_inserted(sql, returning)
          returning_statements = returning.map do |c|
            " INSERTED.#{SQLServer::Utils.extract_identifiers(c).quoted}"
          end

          sql.dup.insert sql.index(/ (DEFAULT )?VALUES/i), " OUTPUT" + returning_statements.join(",")
        end

        # === SQLServer Specific ======================================== #

        def set_identity_insert(table_name, conn, enable)
          internal_raw_execute("SET IDENTITY_INSERT #{table_name} #{enable ? "ON" : "OFF"}", conn, perform_do: true)
        rescue
          raise ActiveRecordError, "IDENTITY_INSERT could not be turned #{enable ? "ON" : "OFF"} for table #{table_name}"
        end

        # === SQLServer Specific (Executing) ============================ #

        def sp_executesql_types_and_parameters(binds)
          types, params = [], []
          binds.each_with_index do |attr, index|
            attr = attr.value if attr.is_a?(Arel::Nodes::BindParam)

            types << "@#{index} #{sp_executesql_sql_type(attr)}"
            params << sp_executesql_sql_param(attr)
          end
          [types, params]
        end

        def sp_executesql_sql_type(attr)
          if attr.respond_to?(:type)
            type = attr.type.is_a?(ActiveModel::Attributes::Normalization::NormalizedValueType) ? attr.type.cast_type : attr.type
            type = type.subtype if type.serialized?

            return type.sqlserver_type if type.respond_to?(:sqlserver_type)

            if type.is_a?(ActiveRecord::Encryption::EncryptedAttributeType) && type.instance_variable_get(:@cast_type).respond_to?(:sqlserver_type)
              return type.instance_variable_get(:@cast_type).sqlserver_type
            end
          end

          value = active_model_attribute?(attr) ? attr.value_for_database : attr

          if value.is_a?(Numeric)
            (value > 2_147_483_647) ? "bigint" : "int"
          else
            "nvarchar(max)"
          end
        end

        def sp_executesql_sql_param(attr)
          return quote(attr) unless active_model_attribute?(attr)

          case value = attr.value_for_database
          when Type::Binary::Data, ActiveRecord::Type::SQLServer::Data
            quote(value)
          else
            quote(type_cast(value))
          end
        end

        def active_model_attribute?(type)
          type.is_a?(::ActiveModel::Attribute)
        end

        def sp_executesql_sql(sql, types, params, name)
          if name == "EXPLAIN"
            params.each.with_index do |param, index|
              substitute_at_finder = /(@#{index})(?=(?:[^']|'[^']*')*$)/ # Finds unquoted @n values.
              sql = sql.sub substitute_at_finder, param.to_s
            end
          else
            types = quote(types.join(", "))
            params = params.map.with_index { |p, i| "@#{i} = #{p}" }.join(", ") # Only p is needed, but with @i helps explain regexp.
            sql = "EXEC sp_executesql #{quote(sql)}"
            sql += ", #{types}, #{params}" unless params.empty?
          end

          sql.freeze
        end

        # === SQLServer Specific (Identity Inserts) ===================== #

        def use_output_inserted?
          self.class.use_output_inserted
        end

        def exclude_output_inserted_table_names?
          !self.class.exclude_output_inserted_table_names.empty?
        end

        def exclude_output_inserted_table_name?(table_name, sql)
          return false unless exclude_output_inserted_table_names?

          table_name ||= get_table_name(sql)
          return false unless table_name

          self.class.exclude_output_inserted_table_names[table_name]
        end

        def exclude_output_inserted_id_sql_type(pk, exclude_output_inserted)
          return "bigint" if exclude_output_inserted.is_a?(TrueClass)
          return exclude_output_inserted[pk.to_sym] if exclude_output_inserted.is_a?(Hash)
          exclude_output_inserted
        end

        def query_requires_identity_insert?(sql)
          return false unless insert_sql?(sql)

          raw_table_name = get_raw_table_name(sql)
          id_column = identity_columns(raw_table_name).first

          if id_column && (
            sql =~ /^\s*(INSERT|EXEC sp_executesql N'INSERT)[^(]+(?:WITH\s*\([^)]*\)\s*)?\([^)]*\b(#{id_column.name})\b,?[^)]*\)/i ||
              sql =~ /^\s*MERGE INTO.+THEN INSERT \([^)]*\b(#{id_column.name})\b,?[^)]*\)/im
          )
            SQLServer::Utils.extract_identifiers(raw_table_name).quoted
          else
            false
          end
        end

        def insert_sql?(sql)
          !(sql =~ /\A\s*(INSERT|EXEC sp_executesql N'INSERT|MERGE INTO.+THEN INSERT)/im).nil?
        end

        def identity_columns(table_name)
          schema_cache.columns(table_name).select(&:is_identity?)
        end

        # === SQLServer Specific (Selecting) ============================ #

        def _raw_select(sql, conn)
          handle = internal_raw_execute(sql, conn)
          handle_to_names_and_values(handle, fetch: :rows)
        ensure
          finish_statement_handle(handle)
        end

        def handle_to_names_and_values(handle, options = {})
          query_options = {}.tap do |qo|
            qo[:timezone] = ActiveRecord.default_timezone || :utc
            qo[:as] = (options[:ar_result] || options[:fetch] == :rows) ? :array : :hash
          end
          results = handle.each(query_options)

          if options[:ar_result]
            columns = handle.fields
            columns = columns.last if columns.any? && columns.all? { |e| e.is_a?(Array) } # If query returns multiple result sets, only return the columns of the last one.
            columns = columns.map(&:downcase) if lowercase_schema_reflection

            ActiveRecord::Result.new(columns, results, affected_rows: handle.affected_rows)
          else
            results
          end
        end

        def finish_statement_handle(handle)
          handle&.cancel
          handle
        end

        def internal_raw_execute(sql, raw_connection, perform_do: false)
          result = raw_connection.execute(sql)
          perform_do ? result.do : result
        end

        # === SQLServer Specific (insert_all / upsert_all support) ===================== #
        def build_sql_for_returning(insert:, insert_all:)
          return "" unless insert_all.returning

          returning_values_sql = if insert_all.returning.is_a?(String)
            insert_all.returning
          else
            Array(insert_all.returning).map do |attribute|
              if insert.model.attribute_alias?(attribute)
                "INSERTED.#{quote_column_name(insert.model.attribute_alias(attribute))} AS #{quote_column_name(attribute)}"
              else
                "INSERTED.#{quote_column_name(attribute)}"
              end
            end.join(",")
          end

          " OUTPUT #{returning_values_sql}"
        end
        private :build_sql_for_returning

        def get_columns_with_uniqueness_constraints(insert_all:, insert:)
          if (unique_by = insert_all.unique_by)
            [unique_by.columns]
          else
            # Compare against every unique constraint (primary key included).
            # Discard constraints that are not fully included on insert.keys. Prevents invalid queries.
            # Example: ignore unique index for columns ["name"] if insert keys is ["description"]
            (insert_all.send(:unique_indexes).map(&:columns) + [insert_all.primary_keys]).select do |columns|
              columns.to_set.subset?(insert.keys.to_set)
            end
          end
        end
        private :get_columns_with_uniqueness_constraints

        def build_sql_for_regular_insert(insert:)
          sql = "INSERT #{insert.into}"
          sql << build_sql_for_returning(insert:, insert_all: insert.send(:insert_all))
          sql << " #{insert.values_list}"
          sql
        end
        private :build_sql_for_regular_insert

        # why is the "PARTITION BY" clause needed?
        # in every DBMS system, insert_all / upsert_all is usually implemented with INSERT, that allows to define what happens
        # when duplicates are found (SKIP OR UPDATE)
        # by default rows are considered to be unique by every unique index on the table
        # but since we have to use MERGE in MSSQL, which in return is a JOIN, we have to perform the "de-duplication" ourselves
        # otherwise the "JOIN" clause would complain about non-unique values and being unable to JOIN the two tables
        # this works easiest by using PARTITION and make sure that any record
        # we are trying to insert is "the first one seen across all the potential columns with uniqueness constraints"
        def partition_by_columns_with_uniqueness_constraints(columns_with_uniqueness_constraints:)
          columns_with_uniqueness_constraints.map.with_index do |group_of_columns_with_uniqueness_constraints, index|
            <<~PARTITION_BY
              ROW_NUMBER() OVER (
                PARTITION BY #{group_of_columns_with_uniqueness_constraints.map { |column| quote_column_name(column) }.join(",")}
                ORDER BY #{group_of_columns_with_uniqueness_constraints.map { |column| "#{quote_column_name(column)} DESC" }.join(",")}
              ) AS rn_#{index}
            PARTITION_BY
          end.join(", ")
        end
        private :partition_by_columns_with_uniqueness_constraints

        def is_first_record_across_all_uniqueness_constraints(columns_with_uniqueness_constraints:)
          columns_with_uniqueness_constraints.map.with_index do |group_of_columns_with_uniqueness_constraints, index|
            "rn_#{index} = 1"
          end.join(" AND ")
        end
        private :is_first_record_across_all_uniqueness_constraints

        def joining_on_columns_with_uniqueness_constraints(columns_with_uniqueness_constraints:)
          columns_with_uniqueness_constraints.map do |columns|
            columns.map do |column|
              "target.#{quote_column_name(column)} = source.#{quote_column_name(column)}"
            end.join(" AND ")
          end.join(") OR (")
        end
        private :joining_on_columns_with_uniqueness_constraints

        # normally, generating the CASE SQL is done entirely by Rails
        # and you would just hook into "touch_model_timestamps_unless" to add your database-specific instructions
        # however, since we need to have "target." for the assignment, we also generate the CASE switch ourselves
        def build_sql_for_recording_timestamps_when_updating(insert:)
          insert.model.timestamp_attributes_for_update_in_model.filter_map do |column_name|
            if insert.send(:touch_timestamp_attribute?, column_name) && !column_name.to_sym.in?(insert.send(:insert_all).updatable_columns)
              "target.#{quote_column_name(column_name)}=CASE WHEN (#{insert.updatable_columns.map { |column| "(source.#{quote_column_name(column)} = target.#{quote_column_name(column)} OR (source.#{quote_column_name(column)} IS NULL AND target.#{quote_column_name(column)} IS NULL))" }.join(" AND ")}) THEN target.#{quote_column_name(column_name)} ELSE #{high_precision_current_timestamp} END,"
            end
          end.join
        end
        private :build_sql_for_recording_timestamps_when_updating
      end
    end
  end
end
