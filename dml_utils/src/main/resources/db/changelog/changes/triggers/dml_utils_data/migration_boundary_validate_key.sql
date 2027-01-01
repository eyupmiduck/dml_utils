CREATE OR REPLACE TRIGGER migration_boundary_validate_key
    BEFORE INSERT OR UPDATE OF boundary_id
    ON dml_utils_data.migration_boundary
    FOR EACH ROW
EXECUTE FUNCTION dml_utils_data.check_migration_boundary_key();

COMMENT ON TRIGGER migration_boundary_validate_key ON dml_utils_data.migration_boundary IS
    'Checks that boundary_id is a canonical migration_key on insert and when '
        'boundary_id is updated; unrelated completion updates do not evaluate '
        'the key validator.';
