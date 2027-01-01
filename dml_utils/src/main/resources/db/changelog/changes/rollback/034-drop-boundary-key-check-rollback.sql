-- Restores the validated migration_boundary_key_check CHECK constraint. It is
-- re-added NOT VALID and then validated so invalid stored rows abort the rollback
-- rather than leaving the old rule silently unenforced.
SELECT ddl_utils.add_check_constraint(
               i_schema_name => 'dml_utils_data',
               i_table_name => 'migration_boundary',
               i_constraint_name => 'migration_boundary_key_check',
               i_check_expression => 'dml_utils_lib.migration_key_is_canonical(boundary_id)'
       );

SELECT ddl_utils_lib.validate_constraint(
               i_schema_name => 'dml_utils_data',
               i_table_name => 'migration_boundary',
               i_constraint_name => 'migration_boundary_key_check',
               i_ddl_lock_timeout => s.ddl_lock_timeout,
               i_sleep_time => s.sleep_time,
               i_statement_duration => s.statement_duration
       )
FROM ddl_utils.get_lock_settings(
             i_schema_name => 'dml_utils_data',
             i_table_name => 'migration_boundary') AS s;
