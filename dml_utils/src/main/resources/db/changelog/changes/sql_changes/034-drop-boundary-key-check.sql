-- Retires the migration_boundary_key_check CHECK constraint now that the
-- migration_boundary_validate_key trigger (dml_utils_data.check_migration_boundary_key)
-- enforces the same canonical-key rule on insert and boundary_id updates. The
-- trigger is installed by triggers.xml before this changeset, so a failure here
-- cannot leave the column unchecked; completion updates no longer re-evaluate
-- the canonical validator.
SELECT ddl_utils.drop_constraint(
               i_schema_name => 'dml_utils_data',
               i_table_name => 'migration_boundary',
               i_constraint_name => 'migration_boundary_key_check'
       );
