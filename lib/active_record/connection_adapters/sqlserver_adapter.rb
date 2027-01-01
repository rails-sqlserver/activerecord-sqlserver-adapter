# frozen_string_literal: true

begin
  require "pure_tds"
rescue LoadError
  require "tiny_tds"
end
require "base64"
require "active_record"
require "active_record/connection_adapters/statement_pool"
require "arel_sqlserver"
require "active_record/connection_adapters/sqlserver/core_ext/active_record"
require "active_record/connection_adapters/sqlserver/core_ext/explain"
require "active_record/connection_adapters/sqlserver/core_ext/explain_subscriber"
require "active_record/connection_adapters/sqlserver/core_ext/attribute_methods"
require "active_record/connection_adapters/sqlserver/core_ext/finder_methods"
require "active_record/connection_adapters/sqlserver/core_ext/preloader"
require "active_record/connection_adapters/sqlserver/core_ext/abstract_adapter"
require "active_record/connection_adapters/sqlserver/version"
require "active_record/connection_adapters/sqlserver/type"
require "active_record/connection_adapters/sqlserver/database_limits"
require "active_record/connection_adapters/sqlserver/database_statements"
require "active_record/connection_adapters/sqlserver/database_tasks"
require "active_record/connection_adapters/sqlserver/savepoints"
require "active_record/connection_adapters/sqlserver/transaction"
require "active_record/connection_adapters/sqlserver/errors"
require "active_record/connection_adapters/sqlserver/schema_creation"
require "active_record/connection_adapters/sqlserver/schema_dumper"
require "active_record/connection_adapters/sqlserver/schema_statements"
require "active_record/connection_adapters/sqlserver/schema_definitions"
require "active_record/connection_adapters/sqlserver/sql_type_metadata"
require "active_record/connection_adapters/sqlserver/showplan"
require "active_record/connection_adapters/sqlserver/ractor_proxy_adapter"
require "active_record/connection_adapters/sqlserver/table_definition"
require "active_record/connection_adapters/sqlserver/quoting"
require "active_record/connection_adapters/sqlserver/utils"
require "active_record/connection_adapters/sqlserver_column"
require "active_record/connection_adapters/sqlserver/json_schema_cache_serializer"
require "active_record/tasks/sqlserver_database_tasks"

module ActiveRecord
  module ConnectionAdapters
    register "sqlserver", "ActiveRecord::ConnectionAdapters::SQLServerAdapter", "active_record/connection_adapters/sqlserver_adapter"

    class SQLServerAdapter < AbstractAdapter
      include SQLServer::Savepoints
      include SQLServer::DatabaseTasks
      include SQLServer::DatabaseLimits
      include SQLServer::SchemaStatements
      include SQLServer::Showplan
      include SQLServer::DatabaseStatements
      include SQLServer::Quoting
      include SQLServer::Version
      include SQLServer::JSONSchemaCacheSerializer

      ADAPTER_NAME = "SQLServer"

      # Default precision for 'time' (See https://docs.microsoft.com/en-us/sql/t-sql/data-types/time-transact-sql)
      DEFAULT_TIME_PRECISION = 7

      attr_reader :spid

      cattr_accessor :cs_equality_operator, instance_accessor: false
      cattr_accessor :use_output_inserted, instance_accessor: false
      cattr_accessor :exclude_output_inserted_table_names, instance_accessor: false
      cattr_accessor :showplan_option, instance_accessor: false
      cattr_accessor :lowercase_schema_reflection

      self.cs_equality_operator = "COLLATE Latin1_General_CS_AS_WS"
      self.use_output_inserted = true
      self.exclude_output_inserted_table_names = Concurrent::Map.new { false }

      NATIVE_DATABASE_TYPES = {
        primary_key: "bigint NOT NULL IDENTITY(1,1) PRIMARY KEY",
        primary_key_nonclustered: "bigint NOT NULL IDENTITY(1,1) PRIMARY KEY NONCLUSTERED",
        integer: {name: "int", limit: 4},
        bigint: {name: "bigint"},
        boolean: {name: "bit"},
        decimal: {name: "decimal"},
        money: {name: "money"},
        smallmoney: {name: "smallmoney"},
        float: {name: "float"},
        real: {name: "real"},
        date: {name: "date"},
        datetime: {name: "datetime"},
        datetime2: {name: "datetime2"},
        datetimeoffset: {name: "datetimeoffset"},
        smalldatetime: {name: "smalldatetime"},
        timestamp: {name: "datetime2(6)"},
        time: {name: "time"},
        char: {name: "char"},
        varchar: {name: "varchar", limit: 8000},
        varchar_max: {name: "varchar(max)"},
        text_basic: {name: "text"},
        nchar: {name: "nchar"},
        string: {name: "nvarchar", limit: 4000},
        text: {name: "nvarchar(max)"},
        ntext: {name: "ntext"},
        binary_basic: {name: "binary"},
        varbinary: {name: "varbinary", limit: 8000},
        binary: {name: "varbinary(max)"},
        uuid: {name: "uniqueidentifier"},
        ss_timestamp: {name: "timestamp"},
        json: {name: "nvarchar(max)"}
      }

      class << self
        def dbconsole(config, options = {})
          sqlserver_config = config.configuration_hash
          args = []

          args += ["-d", config.database.to_s] if config.database
          args += ["-U", sqlserver_config[:username].to_s] if sqlserver_config[:username]
          args += ["-P", sqlserver_config[:password].to_s] if sqlserver_config[:password]
          args += ["-C"] if sqlserver_config[:trust_server_certificate]

          if sqlserver_config[:host]
            host_arg = "tcp:#{sqlserver_config[:host]}"
            host_arg += ",#{sqlserver_config[:port]}" if sqlserver_config[:port]
            args += ["-S", host_arg]
          end

          find_cmd_and_exec("sqlcmd", *args)
        end

        def new_client(config)
          client_class_for(config).new(normalize_client_config(config))
        rescue *driver_errors => error
          if /database .* does not exist|Cannot open database .* requested by the login/i.match?(error.message)
            raise ActiveRecord::NoDatabaseError
          else
            raise
          end
        end

        def client_class_for(config)
          case config[:tds_driver].presence&.to_sym
          when nil
            defined?(PureTds::Client) ? PureTds::Client : TinyTds::Client
          when :pure_tds
            require "pure_tds" unless defined?(PureTds::Client)
            PureTds::Client
          when :tiny_tds
            require "tiny_tds" unless defined?(TinyTds::Client)
            TinyTds::Client
          else
            raise ArgumentError, "Unknown tds_driver #{config[:tds_driver].inspect} (expected :pure_tds or :tiny_tds)"
          end
        end

        def driver_errors
          [
            *(PureTds::Error if defined?(PureTds::Error)),
            *(TinyTds::Error if defined?(TinyTds::Error))
          ]
        end

        def rails_application_name
          Rails.application.class.name.split("::").first
        rescue
          nil # Might not be in a Rails context so we fallback to `nil`.
        end

        def native_database_types # :nodoc:
          NATIVE_DATABASE_TYPES
        end

        def ractor_connection_proxy_class # :nodoc:
          RactorConnectionHandler::SQLServerProxyAdapter
        end

        private

        def normalize_client_config(configuration_hash)
          client_configuration_hash = configuration_hash.except(:tds_driver)
          if client_configuration_hash.key?(:encrypt)
            case client_configuration_hash[:encrypt]
            when nil, ""
              client_configuration_hash.delete(:encrypt)
            when "true"
              client_configuration_hash[:encrypt] = true
            when "false"
              client_configuration_hash[:encrypt] = false
            when "optional", "required", "strict"
              client_configuration_hash[:encrypt] = client_configuration_hash[:encrypt].to_sym
            end
          end
          [:verify_certificate, :trust_server_certificate].each do |boolean_key|
            next unless client_configuration_hash.key?(boolean_key)

            if client_configuration_hash[boolean_key].nil? || client_configuration_hash[boolean_key] == ""
              client_configuration_hash.delete(boolean_key)
            else
              client_configuration_hash[boolean_key] = ActiveModel::Type::Boolean.new.cast(client_configuration_hash[boolean_key])
            end
          end
          client_configuration_hash
        end
      end

      def initialize(...)
        super

        unless @config[:tds_version]
          @config[:tds_version] = (@config[:tds_driver].presence&.to_sym == :tiny_tds || !defined?(PureTds::Client)) ? "7.3" : "7.4"
        end
        @config[:appname] = self.class.rails_application_name unless @config[:appname]
        @config[:login_timeout] = @config[:login_timeout].present? ? @config[:login_timeout].to_i : nil
        @config[:timeout] = @config[:timeout].present? ? @config[:timeout].to_i / 1000 : nil
        @config[:encoding] = @config[:encoding].present? ? @config[:encoding] : nil

        @connection_parameters ||= @config
      end

      # === Abstract Adapter ========================================== #

      def arel_visitor
        Arel::Visitors::SQLServer.new(self)
      end

      def valid_type?(type)
        !native_database_types[type].nil?
      end

      def schema_creation
        SQLServer::SchemaCreation.new(self)
      end

      def supports_ddl_transactions?
        true
      end

      def supports_bulk_alter?
        false
      end

      def supports_advisory_locks?
        false
      end

      def supports_index_sort_order?
        true
      end

      def supports_partial_index?
        true
      end

      def supports_index_include?
        true
      end

      def supports_expression_index?
        false
      end

      def supports_explain?
        true
      end

      def supports_transaction_isolation?
        true
      end

      def supports_indexes_in_create?
        false
      end

      def supports_foreign_keys?
        true
      end

      def supports_views?
        true
      end

      def supports_datetime_with_precision?
        true
      end
      deprecate :supports_datetime_with_precision?, deprecator: ActiveRecord.deprecator

      def supports_check_constraints?
        true
      end

      def supports_json?
        version_year >= 2016
      end

      def supports_comments?
        false
      end

      def supports_comments_in_create?
        false
      end

      def supports_savepoints?
        true
      end

      def supports_optimizer_hints?
        true
      end

      def supports_common_table_expressions?
        true
      end

      def supports_lazy_transactions?
        true
      end

      def supports_in_memory_oltp?
        version_year >= 2014
      end

      def supports_insert_returning?
        true
      end

      def supports_insert_on_duplicate_skip?
        true
      end

      def supports_insert_on_duplicate_update?
        true
      end

      def supports_insert_conflict_target?
        false
      end

      def supports_virtual_columns?
        true
      end

      def ractor_connection_capabilities # :nodoc:
        super.merge(
          supports_advisory_locks?: supports_advisory_locks?,
          supports_bulk_alter?: supports_bulk_alter?,
          supports_check_constraints?: supports_check_constraints?,
          supports_comments?: supports_comments?,
          supports_comments_in_create?: supports_comments_in_create?,
          supports_common_table_expressions?: supports_common_table_expressions?,
          supports_ddl_transactions?: supports_ddl_transactions?,
          supports_explain?: supports_explain?,
          supports_expression_index?: supports_expression_index?,
          supports_foreign_keys?: supports_foreign_keys?,
          supports_index_include?: supports_index_include?,
          supports_index_sort_order?: supports_index_sort_order?,
          supports_indexes_in_create?: supports_indexes_in_create?,
          supports_insert_conflict_target?: supports_insert_conflict_target?,
          supports_insert_on_duplicate_skip?: supports_insert_on_duplicate_skip?,
          supports_insert_on_duplicate_update?: supports_insert_on_duplicate_update?,
          supports_insert_returning?: supports_insert_returning?,
          supports_json?: supports_json?,
          supports_lazy_transactions?: supports_lazy_transactions?,
          supports_optimizer_hints?: supports_optimizer_hints?,
          supports_partial_index?: supports_partial_index?,
          supports_savepoints?: supports_savepoints?,
          supports_transaction_isolation?: supports_transaction_isolation?,
          supports_views?: supports_views?,
          supports_virtual_columns?: supports_virtual_columns?
        )
      end

      def return_value_after_insert?(column) # :nodoc:
        column.is_primary? || column.is_identity?
      end

      def disable_referential_integrity
        tables = tables_with_referential_integrity
        tables.each { |t| execute "ALTER TABLE #{quote_table_name(t)} NOCHECK CONSTRAINT ALL" }
        yield
      ensure
        tables.each { |t| execute "ALTER TABLE #{quote_table_name(t)} CHECK CONSTRAINT ALL" }
      end

      # === Abstract Adapter (Connection Management) ================== #

      def active?
        if @raw_connection&.active?
          verified!
          true
        end
      rescue *connection_errors
        false
      end

      def reconnect
        begin
          @raw_connection&.close
        rescue
          nil
        end
        @raw_connection = nil
        @spid = nil
        @collation = nil

        connect
      end

      def disconnect!
        super

        begin
          @raw_connection&.close
        rescue
          nil
        end
        @raw_connection = nil
        @spid = nil
        @collation = nil
      end

      def clear_cache!(...)
        @view_information = nil
        super
      end

      def reset!
        reset_transaction
        execute "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION"
      end

      # === Abstract Adapter (Misc Support) =========================== #

      def tables_with_referential_integrity
        schemas_and_tables = select_rows <<~SQL.squish
          SELECT DISTINCT s.name, o.name
          FROM sys.foreign_keys i
          INNER JOIN sys.objects o ON i.parent_object_id = o.OBJECT_ID
          INNER JOIN sys.schemas s ON o.schema_id = s.schema_id
        SQL
        schemas_and_tables.map do |schema_table|
          schema, table = schema_table
          "#{SQLServer::Utils.quoted_raw(schema)}.#{SQLServer::Utils.quoted_raw(table)}"
        end
      end

      def pk_and_sequence_for(table_name)
        pk = primary_key(table_name)
        pk ? [pk, nil] : nil
      end

      # === SQLServer Specific (DB Reflection) ======================== #

      def sqlserver?
        true
      end

      def sqlserver_azure?
        !!(sqlserver_version =~ /Azure/i)
      end

      def database_prefix_remote_server?
        return false if database_prefix.blank?

        name = SQLServer::Utils.extract_identifiers(database_prefix)
        name.fully_qualified? && name.object.blank?
      end

      def database_prefix
        @connection_parameters[:database_prefix]
      end

      def database_prefix_identifier(name)
        if database_prefix_remote_server?
          SQLServer::Utils.extract_identifiers("#{database_prefix}#{name}")
        else
          SQLServer::Utils.extract_identifiers(name)
        end
      end

      def version
        self.class::VERSION
      end

      def get_database_version # :nodoc:
        version_year
      end

      def check_version # :nodoc:
        if schema_cache.database_version < 2012
          raise "Your version of SQL Server (#{database_version}) is too old. SQL Server Active Record supports 2012 or higher."
        end
      end

      class << self
        protected

        def initialize_type_map(m)
          m.register_type %r{.*}, SQLServer::Type::UnicodeString.new

          # Exact Numerics
          register_class_with_limit m, "bigint(8)", SQLServer::Type::BigInteger
          m.alias_type "bigint", "bigint(8)"
          register_class_with_limit m, "int(4)", SQLServer::Type::Integer
          m.alias_type "integer", "int(4)"
          m.alias_type "int", "int(4)"
          register_class_with_limit m, "smallint(2)", SQLServer::Type::SmallInteger
          m.alias_type "smallint", "smallint(2)"
          register_class_with_limit m, "tinyint(1)", SQLServer::Type::TinyInteger
          m.alias_type "tinyint", "tinyint(1)"
          m.register_type "bit", SQLServer::Type::Boolean.new
          m.register_type %r{\Adecimal}i do |sql_type|
            scale = extract_scale(sql_type)
            precision = extract_precision(sql_type)
            if scale == 0
              SQLServer::Type::DecimalWithoutScale.new(precision: precision)
            else
              SQLServer::Type::Decimal.new(precision: precision, scale: scale)
            end
          end
          m.alias_type %r{\Anumeric}i, "decimal"
          m.register_type "money", SQLServer::Type::Money.new
          m.register_type "smallmoney", SQLServer::Type::SmallMoney.new

          # Approximate Numerics
          m.register_type "float", SQLServer::Type::Float.new
          m.register_type "real", SQLServer::Type::Real.new

          # Date and Time
          m.register_type "date", SQLServer::Type::Date.new
          m.register_type %r{\Adatetime} do |sql_type|
            precision = extract_precision(sql_type)
            if precision
              SQLServer::Type::DateTime2.new precision: precision
            else
              SQLServer::Type::DateTime.new
            end
          end
          m.register_type %r{\Adatetimeoffset}i do |sql_type|
            precision = extract_precision(sql_type)
            SQLServer::Type::DateTimeOffset.new precision: precision
          end
          m.register_type "smalldatetime", SQLServer::Type::SmallDateTime.new
          m.register_type %r{\Atime}i do |sql_type|
            precision = extract_precision(sql_type) || DEFAULT_TIME_PRECISION
            SQLServer::Type::Time.new precision: precision
          end

          # Character Strings
          register_class_with_limit m, %r{\Achar}i, SQLServer::Type::Char
          register_class_with_limit m, %r{\Avarchar}i, SQLServer::Type::Varchar
          m.register_type "varchar(max)", SQLServer::Type::VarcharMax.new
          m.register_type "text", SQLServer::Type::Text.new

          # Unicode Character Strings
          register_class_with_limit m, %r{\Anchar}i, SQLServer::Type::UnicodeChar
          register_class_with_limit m, %r{\Anvarchar}i, SQLServer::Type::UnicodeVarchar
          m.alias_type "string", "nvarchar(4000)"
          m.register_type "nvarchar(max)", SQLServer::Type::UnicodeVarcharMax.new
          m.register_type "nvarchar(max)", SQLServer::Type::UnicodeVarcharMax.new
          m.register_type "ntext", SQLServer::Type::UnicodeText.new

          # Binary Strings
          register_class_with_limit m, %r{\Abinary}i, SQLServer::Type::Binary
          register_class_with_limit m, %r{\Avarbinary}i, SQLServer::Type::Varbinary
          m.register_type "varbinary(max)", SQLServer::Type::VarbinaryMax.new

          # Other Data Types
          m.register_type "uniqueidentifier", SQLServer::Type::Uuid.new
          m.register_type "timestamp", SQLServer::Type::Timestamp.new
        end
      end

      TYPE_MAP = Type::TypeMap.new.tap { |m| initialize_type_map(m) }

      protected

      # === Abstract Adapter (Misc Support) =========================== #

      def type_map
        TYPE_MAP
      end

      def translate_exception(exception, message:, sql:, binds:)
        if defined?(PureTds::ConnectionError) && exception.is_a?(PureTds::ConnectionError)
          return ConnectionNotEstablished.new(message, connection_pool: @pool)
        end

        case message
        when /(SQL Server client is not connected)|(failed to execute statement)|(failed dbsqlsend)|(DBPROCESS is dead or not enabled)|(closed connection)/i
          ConnectionNotEstablished.new(message, connection_pool: @pool)
        when /(cannot insert duplicate key .* with unique index) | (violation of (unique|primary) key constraint)/i
          RecordNotUnique.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /(conflicted with the foreign key constraint) | (The DELETE statement conflicted with the REFERENCE constraint)/i
          InvalidForeignKey.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /has been chosen as the deadlock victim/i
          DeadlockVictim.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /database .* does not exist|Cannot open database .* requested by the login/i
          NoDatabaseError.new(message, connection_pool: @pool)
        when /data would be truncated/
          ValueTooLong.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /connection timed out/
          StatementTimeout.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /Column '(.*)' is not the same data type as referencing column '(.*)' in foreign key/
          MismatchedForeignKey.new(message: message, connection_pool: @pool)
        when /Cannot insert the value NULL into column.*does not allow nulls/
          NotNullViolation.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /Arithmetic overflow error/
          RangeError.new(message, sql: sql, binds: binds, connection_pool: @pool)
        when /statement conflicted with the CHECK constraint/
          CheckViolation.new(message, sql: sql, binds: binds, connection_pool: @pool)
        else
          super
        end
      end

      # === SQLServer Specific (Connection Management) ================ #

      def connection_errors
        self.class.driver_errors
      end

      def initialize_dateformatter
        @database_dateformat = user_options_dateformat
        a, b, c = @database_dateformat.each_char.to_a
        [a, b, c].each { |f| f.upcase! if f == "y" }

        dateformat = "%#{a}-%#{b}-%#{c}"

        ActiveSupport::DateFormats.register(:_sqlserver_dateformat, dateformat)
        ActiveSupport::TimeFormats.register(:_sqlserver_dateformat, dateformat)
        ActiveSupport::TimeFormats.register(:_sqlserver_time, "%H:%M:%S")
        ActiveSupport::TimeFormats.register(:_sqlserver_datetime, "#{dateformat} %H:%M:%S")
        ActiveSupport::TimeFormats.register(:_sqlserver_datetimeoffset, lambda { |time|
          time.strftime "#{dateformat} %H:%M:%S.%9N #{time.formatted_offset}"
        })
      end

      def version_year
        @version_year ||=
          if /vNext/.match?(sqlserver_version)
            2016
          else
            /SQL Server (\d+)/.match(sqlserver_version).to_a.last.to_s.to_i
          end
      end

      def sqlserver_version
        @sqlserver_version ||= execute("SELECT @@version", "SCHEMA").rows.first.first.to_s
      end

      private

      def connect
        @raw_connection = self.class.new_client(@connection_parameters)
      end

      def configure_connection
        if @config[:azure]
          @raw_connection.execute("SET ANSI_NULLS ON").do
          @raw_connection.execute("SET ANSI_NULL_DFLT_ON ON").do
          @raw_connection.execute("SET ANSI_PADDING ON").do
          @raw_connection.execute("SET ANSI_WARNINGS ON").do
        else
          @raw_connection.execute("SET ANSI_DEFAULTS ON").do
        end

        @raw_connection.execute("SET QUOTED_IDENTIFIER ON").do
        @raw_connection.execute("SET CURSOR_CLOSE_ON_COMMIT OFF").do
        @raw_connection.execute("SET IMPLICIT_TRANSACTIONS OFF").do
        @raw_connection.execute("SET TEXTSIZE 2147483647").do
        @raw_connection.execute("SET CONCAT_NULL_YIELDS_NULL ON").do

        @spid = _raw_select("SELECT @@SPID", @raw_connection).first.first

        initialize_dateformatter
        use_database
      end
    end
  end
end
