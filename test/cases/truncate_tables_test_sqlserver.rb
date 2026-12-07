# frozen_string_literal: true

require "cases/helper_sqlserver"

class TruncateTablesTestSQLServer < ActiveRecord::TestCase
  self.use_transactional_tests = false

  before do
    @connection = ActiveRecord::Base.lease_connection
    @connection.create_table(:sst_truncate_parents, force: true) { |t| t.string :name }
    @connection.create_table(:sst_truncate_empty_parents, force: true) { |t| t.string :name }
    @connection.create_table(:sst_truncate_children, force: true) do |t|
      t.references :sst_truncate_parent, foreign_key: true
      t.references :sst_truncate_empty_parent, foreign_key: true
    end
  end

  after do
    @connection.drop_table :sst_truncate_children, if_exists: true
    @connection.drop_table :sst_truncate_parents, if_exists: true
    @connection.drop_table :sst_truncate_empty_parents, if_exists: true
  end

  it "truncates tables that are referenced by a foreign key and restarts their identity" do
    @connection.execute("INSERT INTO sst_truncate_parents (name) VALUES ('a'), ('b')")
    @connection.execute("INSERT INTO sst_truncate_children (sst_truncate_parent_id) VALUES (2)")

    @connection.truncate_tables("sst_truncate_children", "sst_truncate_parents", "sst_truncate_empty_parents")

    assert_equal 0, @connection.select_value("SELECT COUNT(*) FROM sst_truncate_parents")
    assert_equal 0, @connection.select_value("SELECT COUNT(*) FROM sst_truncate_children")

    @connection.execute("INSERT INTO sst_truncate_parents (name) VALUES ('c')")
    assert_equal 1, @connection.select_value("SELECT MAX(id) FROM sst_truncate_parents")

    @connection.execute("INSERT INTO sst_truncate_empty_parents (name) VALUES ('d')")
    assert_equal 1, @connection.select_value("SELECT MAX(id) FROM sst_truncate_empty_parents")

    assert_equal 2, @connection.select_value(<<~SQL.squish)
      SELECT COUNT(*) FROM sys.foreign_keys
      WHERE parent_object_id = OBJECT_ID('sst_truncate_children') AND is_disabled = 0
    SQL
  end
end
