CREATE OR REPLACE FUNCTION dml_utils_data.check_migration_boundary_key()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY INVOKER
AS
$$
BEGIN
    IF NOT dml_utils_lib.migration_key_is_canonical(NEW.boundary_id) THEN
        RAISE EXCEPTION
            'new row for relation "migration_boundary" violates check constraint "migration_boundary_key_check"'
            USING ERRCODE = '23514',
                SCHEMA = 'dml_utils_data',
                TABLE = 'migration_boundary',
                CONSTRAINT = 'migration_boundary_key_check';
    END IF;

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION dml_utils_data.check_migration_boundary_key IS
    'BEFORE INSERT OR UPDATE OF boundary_id trigger that rejects a '
        'non-canonical migration_boundary.boundary_id with the same 23514 '
        'error, message and constraint name as the former '
        'migration_boundary_key_check CHECK constraint, without re-evaluating it '
        'on unrelated boundary completion updates.';
