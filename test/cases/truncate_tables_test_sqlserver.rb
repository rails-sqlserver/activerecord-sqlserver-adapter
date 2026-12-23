# frozen_string_literal: true

require "cases/helper_sqlserver"

class TruncateTablesTestSQLServer < ActiveRecord::TestCase
  self.use_transactional_tests = false

  TABLES = %w[sst_truncate_children sst_truncate_trees sst_truncate_parents sst_truncate_empty_parents sst_truncate_seeded_parents]

  before do
    @connection = ActiveRecord::Base.lease_connection
    drop_tables
    @connection.create_table(:sst_truncate_parents) { |t| t.string :name }
    @connection.create_table(:sst_truncate_empty_parents) { |t| t.string :name }
    @connection.execute("CREATE TABLE sst_truncate_seeded_parents (id int IDENTITY(10, 5) PRIMARY KEY, name nvarchar(50))")
    @connection.create_table(:sst_truncate_children) do |t|
      t.references :sst_truncate_parent, foreign_key: true
      t.references :sst_truncate_empty_parent, foreign_key: true
      t.references :sst_truncate_seeded_parent, foreign_key: true, type: :integer
    end
    @connection.create_table(:sst_truncate_trees) do |t|
      t.references :parent, foreign_key: {to_table: :sst_truncate_trees}
    end
  end

  after do
    drop_tables
  end

  it "empties tables that are referenced by a foreign key and restarts their identity" do
    @connection.execute("INSERT INTO sst_truncate_parents (name) VALUES ('a'), ('b')")
    @connection.execute("INSERT INTO sst_truncate_seeded_parents (name) VALUES ('a'), ('b')")
    @connection.execute("INSERT INTO sst_truncate_children (sst_truncate_parent_id, sst_truncate_seeded_parent_id) VALUES (2, 15)")
    @connection.execute("INSERT INTO sst_truncate_children (sst_truncate_parent_id) VALUES (1)")

    # Parents first, so that it only works with the foreign keys switched off.
    @connection.truncate_tables(*TABLES.reverse)

    TABLES.each { |table| assert_equal 0, count(table) }
    assert_equal 1, next_id("sst_truncate_parents")
    assert_equal 1, next_id("sst_truncate_empty_parents")
    assert_equal 10, next_id("sst_truncate_seeded_parents")
    assert_equal 1, next_id("sst_truncate_children", "sst_truncate_parent_id", 1)

    # A second run starts from identities that the first run reseeded.
    @connection.truncate_tables(*TABLES.reverse)

    assert_equal 1, next_id("sst_truncate_parents")
    assert_equal 10, next_id("sst_truncate_seeded_parents")
  end

  it "leaves the foreign keys enabled" do
    @connection.truncate_tables(*TABLES)

    assert_equal 4, @connection.select_value(<<~SQL.squish)
      SELECT COUNT(*) FROM sys.foreign_keys
      WHERE parent_object_id IN (OBJECT_ID('sst_truncate_children'), OBJECT_ID('sst_truncate_trees')) AND is_disabled = 0
    SQL
  end

  it "still truncates tables that only reference themselves or that nothing references" do
    @connection.execute("INSERT INTO sst_truncate_trees (parent_id) VALUES (NULL)")

    statements = capture_sql { @connection.truncate_tables(*TABLES) }.grep(/TRUNCATE|DELETE/)

    assert_equal 2, statements.grep(/\ATRUNCATE TABLE \[sst_truncate_(children|trees)\]/).size
    assert_equal 3, statements.grep(/\ADELETE FROM \[sst_truncate_\w*parents\]/).size
    assert_equal 5, statements.size
    assert_equal 1, next_id("sst_truncate_trees", "parent_id", "NULL")
  end

  it "raises for a table that does not exist" do
    assert_raises(ActiveRecord::StatementInvalid) do
      @connection.truncate_tables("sst_truncate_parents", "sst_truncate_missing")
    end
  end

  private

  def drop_tables
    TABLES.each { |table| @connection.drop_table table, if_exists: true }
  end

  def count(table)
    @connection.select_value("SELECT COUNT(*) FROM #{table}")
  end

  def next_id(table, column = "name", value = "'c'")
    @connection.execute("INSERT INTO #{table} (#{column}) VALUES (#{value})")
    @connection.select_value("SELECT MAX(id) FROM #{table}")
  end
end
